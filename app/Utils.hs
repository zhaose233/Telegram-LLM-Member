{-# LANGUAGE OverloadedStrings #-}

module Utils where

import           Data.Maybe
import           Control.Monad (join)

import           Data.Text (Text)
import qualified Data.Text as T
import           Data.List
import qualified Data.ByteString.Lazy as LB
import           Data.Aeson
import           Data.String.Conversions
import           Data.Ini.Config

import           Data.Time.Clock
import           Data.Time.Clock.POSIX

import           Telegram.Bot.API.Types.Message
import           Telegram.Bot.API.GettingUpdates (extractUpdateMessage)
import           Telegram.Bot.API.Types.User
import           Telegram.Bot.API.Types.Chat
import           Telegram.Bot.API.Types.Sticker
import           Telegram.Bot.API.Types.PhotoSize
import           Telegram.Bot.API.Types.Video
import           Telegram.Bot.API.Types.TextQuote
import           Telegram.Bot.API.Types.Common

import           Database.SQLite.Simple ( ToRow(..) )   
import           Database.SQLite.Simple.ToField
import           Database.SQLite.Simple.ToRow

data BotConfig = BotConfig {
                            botToken :: Text,
                            botAdmin :: Text,
                            botDB    :: Text
                           } deriving (Show)

data DatabaseMessage = DatabaseMessage
  {
    dbmsgId             :: Integer
  , dbmsgTime           :: UTCTime
  , dbmsgChatId         :: Integer
  , dbmsgUsername       :: Maybe Text
  , dbmsgUserId         :: Maybe Integer
  , dbmsgUserFirstname  :: Maybe Text
  , dbmsgSenderChatId   :: Maybe Integer
  , dbmsgSenderChatUsername :: Maybe Text
  , dbmsgSenderChatFirstname :: Maybe Text
  , dbmsgReplyId        :: Maybe Integer
  , dbmsgQuote          :: Maybe Text
  , dbmsgViaBot         :: Maybe Text
  , dbmsgText           :: Maybe Text
  , dbmsgStickerId      :: Maybe Text
  , dbmsgStickerEmoji   :: Maybe Text
  , dbmsgPhoto          :: Maybe Text
  , dbmsgVideo          :: Maybe Text
  , dbmsgOthers         :: Text
  } deriving (Show)

instance ToRow DatabaseMessage where
  toRow dbmsg = 
    [
      toField (dbmsgId dbmsg)
    , toField (dbmsgTime dbmsg)
    , toField (dbmsgChatId dbmsg)
    , toField (dbmsgUsername dbmsg)
    , toField (dbmsgUserId dbmsg)
    , toField (dbmsgUserFirstname dbmsg)
    , toField (dbmsgSenderChatId dbmsg)
    , toField (dbmsgSenderChatUsername dbmsg)
    , toField (dbmsgSenderChatFirstname dbmsg)
    , toField (dbmsgReplyId dbmsg)
    , toField (dbmsgQuote dbmsg)
    , toField (dbmsgViaBot dbmsg)
    , toField (dbmsgText dbmsg)
    , toField (dbmsgStickerId dbmsg)
    , toField (dbmsgStickerEmoji dbmsg)
    , toField (dbmsgPhoto dbmsg)
    , toField (dbmsgVideo dbmsg)
    , toField (dbmsgOthers dbmsg)
    ]

toDatabaseMessage :: Message -> DatabaseMessage
toDatabaseMessage msg = dbmsg
  where
    MessageId msgid'  = messageMessageId msg
    ChatId msgchatid' = chatId $ messageChat msg
    msguserid'     = (\(UserId x) -> x) <$> userId <$> messageFrom msg
    msgreplyid'     = (\(MessageId x) -> x) <$> messageMessageId <$> messageReplyToMessage msg
    msgusername'   = join $ userUsername <$> messageFrom msg
    msguserfirst'  = userFirstName <$> messageFrom msg
    msgsenderid'   = (\(ChatId x) -> x) <$> chatId <$> messageSenderChat msg
    msgsenderusername' = join $ chatUsername <$> messageSenderChat msg
    msgsenderfirst' = join $ chatFirstName <$> messageSenderChat msg
    msgviabot'      = join $ userUsername <$> messageViaBot msg
    msgtext'        = messageText msg
    msgstickerid'   = (\(FileId x) -> x) <$> stickerFileId <$> messageSticker msg
    msgstickeremoji' = join $ stickerEmoji <$> messageSticker msg
    msgphoto'       = (\(FileId x) -> x) <$> (\(x:xs) -> photoSizeFileId x) <$> (sortBy (\a b -> compare (photoSizeWidth b) (photoSizeWidth a))) <$> messagePhoto msg
    msgvideo'       = (\(FileId x) -> x) <$> videoFileId <$> messageVideo msg  
    msgothers'      = (cs (encode msg)) :: Text
    dbmsg = DatabaseMessage
              {
                dbmsgId         = msgid'
              , dbmsgTime       = posixSecondsToUTCTime $ messageDate msg
              , dbmsgChatId     = msgchatid'
              , dbmsgUsername      = msgusername'
              , dbmsgUserId        = msguserid'
              , dbmsgUserFirstname = msguserfirst'
              , dbmsgSenderChatId  = msgsenderid'
              , dbmsgSenderChatUsername  = msgsenderusername'
              , dbmsgSenderChatFirstname = msgsenderfirst'
              , dbmsgReplyId      = msgreplyid'
              , dbmsgQuote        = textQuoteText <$> messageQuote msg
              , dbmsgViaBot       = msgviabot'
              , dbmsgText         = msgtext'
              , dbmsgStickerId    = msgstickerid'
              , dbmsgStickerEmoji = msgstickeremoji'
              , dbmsgPhoto        = msgphoto'
              , dbmsgVideo        = msgvideo'
              , dbmsgOthers       = msgothers'
              }

configParser :: IniParser BotConfig
configParser = section "BOT" $ do
  token <- field "Token"
  admin <- field "Admin"
  db    <- field "Database"
  return $ BotConfig { botToken = token, botAdmin = admin, botDB = db }